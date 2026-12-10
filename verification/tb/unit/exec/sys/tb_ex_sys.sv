// tb_ex_sys.sv — CSR/SYS 执行单元（openpif_ex_sys）单元 TB
//
// 覆盖
//   - CSRRW / CSRRS / CSRRC 三种操作 + 立即数形态（src = zimm）：
//     rd = 旧 rdata、csr_wdata = 按 op 算好的最终写值（retire 固定 CSR_RW 提交）；
//   - rd = x0：抑制 rd 写回（rd_valid=0），但仍抑制不了 CSR 写；
//   - set/clear 命中已置位：RS 置位、RC 清位；
//   - 非法 CSR：不写 CSR、不写 rd，报 EXC_ILLEGAL + mtval=inst；
//   - mret/sret/wfi/ebreak/dret：完成脉冲与特权违例（TSR/TW）；
//   - fence/fence.i：排空未满足时 ser_req 保持、ser_done=0；满足后单拍 ser_done；
//   - 背靠背串行化：两个不同 tag 在连续两拍各完成一次，无死拍；
//   - 同一 uop 保持：只完成一次；flush 取消完成并在撤除后重新可完成；
//   - fcsr/fflags/frm：写数据合并；I-143 之后这三笔是 **CSR 文件**的写（fcsr 是唯一
//     权威存储），`fcsr_we/fcsr_wdata` 与 `wb_fcsr_*` 旧 FPU 侧带保留但已无对端。
//
// 判据：TB ex_sys: PASS n, FAIL 0。
`timescale 1ns/1ps
module tb_ex_sys;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_csr_pkg::*;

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

  logic              rst_n = 1'b0;
  logic              flush;
  logic              op_valid;
  fu_e               fu;
  logic [11:0]       csr_addr;
  csr_op_e           csr_op;
  logic [63:0]       src;
  logic              dst_is_x0;
  logic [ROB_W-1:0]  rob_tag;
  logic [VA_W-1:0]   pc;
  logic [31:0]       inst;
  logic              is_rob_head;

  logic              is_fence_inst, is_fencei_inst;
  logic              is_wfi, is_ebreak, is_mret, is_sret, is_dret, is_ecall;

  logic              dec_exc_valid;
  exc_cause_e        dec_exc_cause;
  logic [VA_W-1:0]   dec_exc_tval;

  logic [1:0]        prv;
  logic [63:0]       mstatus;

  logic [63:0]       i_csr_rdata;
  logic              i_csr_hit, i_csr_illegal;
  logic              sq_empty, fence_ack_in;
  logic [4:0]        i_fflags;
  logic [2:0]        i_frm;

  logic              csr_req, csr_write, csr_rd_is_x0;
  logic [11:0]       csr_addr_o;
  csr_op_e           csr_op_o;
  logic [63:0]       csr_wdata;
  logic              rd_valid;
  logic [63:0]       rd;
  logic              wb_valid;
  logic [ROB_W-1:0]  wb_rob_tag;
  logic              wb_csr_en, wb_fcsr_en;
  logic [11:0]       wb_csr_addr;
  logic [63:0]       wb_csr_wdata, wb_fcsr_wdata;
  logic              ser_req, ser_done, fence_req, fence_ack_o;
  logic              xret_valid, xret_sret, wfi_o, ebreak_o, dret_o;
  logic              exc_valid;
  exc_cause_e        exc_cause;
  logic [VA_W-1:0]   exc_tval;
  logic [63:0]       fcsr_wdata;
  logic              fcsr_we;
  logic [2:0]        frm_o;

  openpif_ex_sys dut (
      .clk_i            (clk),
      .rst_n_i          (rst_n),
      .flush_i          (flush),
      .op_valid_i       (op_valid),
      .fu_i             (fu),
      .csr_addr_i       (csr_addr),
      .csr_op_i         (csr_op),
      .src_i            (src),
      .dst_is_x0_i      (dst_is_x0),
      .rob_tag_i        (rob_tag),
      .pc_i             (pc),
      .inst_i           (inst),
      .is_rob_head_i    (is_rob_head),
      .is_fence_inst_i  (is_fence_inst),
      .is_fencei_inst_i (is_fencei_inst),
      .is_wfi_i         (is_wfi),
      .is_ebreak_i      (is_ebreak),
      .is_mret_i        (is_mret),
      .is_sret_i        (is_sret),
      .is_dret_i        (is_dret),
      .is_ecall_i       (is_ecall),
      .dec_exc_valid_i  (dec_exc_valid),
      .dec_exc_cause_i  (dec_exc_cause),
      .dec_exc_tval_i   (dec_exc_tval),
      .prv_i            (prv),
      .mstatus_i        (mstatus),
      .is_xt_cache_i    (1'b0), .mcper_sper_i (1'b1), .mx_ucme_i (1'b0),
      .i_csr_rdata      (i_csr_rdata),
      .i_csr_hit        (i_csr_hit),
      .i_csr_illegal    (i_csr_illegal),
      .sq_empty_i       (sq_empty),
      .fence_ack_i      (fence_ack_in),
      .i_fflags         (i_fflags),
      .i_frm            (i_frm),
      .csr_req_o        (csr_req),
      .csr_addr_o       (csr_addr_o),
      .csr_op_o         (csr_op_o),
      .csr_wdata_o      (csr_wdata),
      .csr_write_o      (csr_write),
      .csr_rd_is_x0_o   (csr_rd_is_x0),
      .rd_valid_o       (rd_valid),
      .rd_o             (rd),
      .wb_valid_o       (wb_valid),
      .wb_rob_tag_o     (wb_rob_tag),
      .wb_csr_en_o      (wb_csr_en),
      .wb_csr_addr_o    (wb_csr_addr),
      .wb_csr_wdata_o   (wb_csr_wdata),
      .wb_fcsr_en_o     (wb_fcsr_en),
      .wb_fcsr_wdata_o  (wb_fcsr_wdata),
      .ser_req_o        (ser_req),
      .ser_done_o       (ser_done),
      .fence_req_o      (fence_req),
      .fence_ack_o      (fence_ack_o),
      .xret_valid_o     (xret_valid),
      .xret_sret_o      (xret_sret),
      .wfi_o            (wfi_o),
      .ebreak_o         (ebreak_o),
      .dret_o           (dret_o),
      .exc_valid_o      (exc_valid),
      .exc_cause_o      (exc_cause),
      .exc_tval_o       (exc_tval),
      .fcsr_wdata_o     (fcsr_wdata),
      .fcsr_we_o        (fcsr_we),
      .frm_o            (frm_o)
  );

  task automatic defaults();
    flush          = 1'b0;
    op_valid       = 1'b0;
    fu             = FU_CSR;
    csr_addr       = CSR_MSTATUS;
    csr_op         = CSR_NOP;
    src            = 64'd0;
    dst_is_x0      = 1'b0;
    rob_tag        = 8'd0;
    pc             = '0;
    inst           = 32'h0000_0073;
    is_rob_head    = 1'b1;
    is_fence_inst  = 1'b0;
    is_fencei_inst = 1'b0;
    is_wfi         = 1'b0;
    is_ebreak      = 1'b0;
    is_mret        = 1'b0;
    is_sret        = 1'b0;
    is_dret        = 1'b0;
    is_ecall       = 1'b0;
    dec_exc_valid  = 1'b0;
    dec_exc_cause  = EXC_NONE;
    dec_exc_tval   = '0;
    prv            = PRV_M;
    mstatus        = 64'd0;
    i_csr_rdata    = 64'h0000_0000_0000_00F0;
    i_csr_hit      = 1'b1;
    i_csr_illegal  = 1'b0;
    sq_empty       = 1'b1;
    fence_ack_in   = 1'b1;
    i_fflags       = 5'h15;
    i_frm          = 3'd3;
  endtask

  // 撤掉当前 uop，等到 fired_q 被清掉
  task automatic clear_op();
    @(negedge clk);
    op_valid       = 1'b0;
    flush          = 1'b0;
    fu             = FU_CSR;
    is_fence_inst  = 1'b0;
    is_fencei_inst = 1'b0;
    is_wfi         = 1'b0;
    is_ebreak      = 1'b0;
    is_mret        = 1'b0;
    is_sret        = 1'b0;
    is_dret        = 1'b0;
    is_ecall       = 1'b0;
    dec_exc_valid  = 1'b0;
    @(negedge clk);
    #0.1;
  endtask

  initial begin
    defaults();
    repeat (4) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk);

    // ===================================================================
    // 1) CSRRW：rd = 旧值、csr_wdata = 未加工源、w3 侧单单拍
    // ===================================================================
    op_valid    = 1'b1;
    fu          = FU_CSR;
    csr_addr    = CSR_MSCRATCH;
    csr_op      = CSR_RW;
    src         = 64'hDEAD_BEEF_1234_5678;
    dst_is_x0   = 1'b0;
    rob_tag     = 8'd5;
    is_rob_head = 1'b1;
    #0.2;
    chk(csr_req && (csr_addr_o == CSR_MSCRATCH) && (csr_op_o == CSR_RW),
        "CSRRW: read query drives csr addr/op");
    chk(csr_write, "CSRRW: csr_write");
    chk(csr_wdata == 64'hDEAD_BEEF_1234_5678, "CSRRW: csr_wdata = source");
    chk(rd == 64'h0000_0000_0000_00F0, "CSRRW: rd = old rdata");
    chk(rd_valid, "CSRRW: rd_valid");
    chk(!csr_rd_is_x0, "CSRRW: rd_is_x0=0");
    chk(wb_valid && (wb_rob_tag == 8'd5), "CSRRW: wb valid with tag");
    chk(wb_csr_en && (wb_csr_addr == CSR_MSCRATCH) &&
        (wb_csr_wdata == 64'hDEAD_BEEF_1234_5678),
        "CSRRW: w3 CSR sideband");
    chk(ser_req && ser_done, "CSRRW: ser_req/ser_done same cycle");
    chk(!exc_valid, "CSRRW: no exception");
    @(posedge clk);
    #0.2;
    chk(!ser_done && !wb_valid, "CSRRW: held uop completes only once");
    clear_op();

    // ===================================================================
    // 2) CSRRS：置位已置位（rdata=0xF0, src=0x0F ⇒ 0xFF），提交源仍为 raw
    // ===================================================================
    op_valid = 1'b1; csr_op = CSR_RS; csr_addr = CSR_MSTATUS;
    src = 64'h0F; rob_tag = 8'd6; #0.2;
    chk(csr_wdata == 64'hFF, "CSRRS: csr_wdata = rdata | src");
    chk(wb_csr_wdata == 64'hFF, "CSRRS: w3 commit data is effective");
    chk(rd == 64'hF0, "CSRRS: rd = old");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 3) CSRRC：清已置位（rdata=0xFF, src=0x0F ⇒ 0xF0）
    // ===================================================================
    i_csr_rdata = 64'hFF;
    op_valid = 1'b1; csr_op = CSR_RC; src = 64'h0F; rob_tag = 8'd7; #0.2;
    chk(csr_wdata == 64'hF0, "CSRRC: csr_wdata = rdata & ~src");
    chk(rd == 64'hFF, "CSRRC: rd = old");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 4) 立即数形态（zimm 走同一 src 口）
    // ===================================================================
    i_csr_rdata = 64'h100;
    op_valid = 1'b1; csr_op = CSR_RS; src = 64'd5; rob_tag = 8'd8; #0.2;
    chk(csr_wdata == 64'h105, "CSRRSI: csr_wdata = rdata | zimm");
    @(posedge clk); #0.2; clear_op();
    op_valid = 1'b1; csr_op = CSR_RW; src = 64'hFF00; rob_tag = 8'd9; #0.2;
    chk(csr_wdata == 64'hFF00, "CSRRWI: csr_wdata = zimm");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 4b) I-40：**只读 CSR 访问也必须写 rd**
    //     `csrrs rd, cycle, x0` / `csrr rd, mscratch` 这类"源为 0、不改 CSR"的
    //     访问在 ISA 里仍然把旧值写进 rd；曾经用 `is_write_c` 门控 rd_valid_o，
    //     导致 rdcycle 的结果永远进不了 PRF（消费者读到该 preg 的旧内容）。
    // ===================================================================
    i_csr_rdata = 64'h1234;
    csr_addr = CSR_CYCLE;
    op_valid = 1'b1; csr_op = CSR_RS; src = 64'd0; rob_tag = 8'd40; #0.2;
    chk(rd == 64'h1234, "I-40 rdcycle: rd = old cycle value");
    chk(rd_valid, "I-40 rdcycle: rd_valid (must write PRF)");
    chk(!csr_write, "I-40 rdcycle: source 0 does not modify the CSR");
    chk(wb_valid && ser_done, "I-40 rdcycle: completes");
    @(posedge clk); #0.2; clear_op();
    // 读写形态下同样必须写 rd（csrrs 且源非 0）
    i_csr_rdata = 64'h0F0;
    csr_addr = CSR_MSTATUS;
    op_valid = 1'b1; csr_op = CSR_RS; src = 64'd1; rob_tag = 8'd41; #0.2;
    chk(rd_valid && (rd == 64'h0F0), "I-40 csrrs: rd_valid = 1");
    chk(csr_write, "I-40 csrrs: CSR write committed");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 5) rd = x0：抑制读回写，但仍写 CSR
    // ===================================================================
    i_csr_rdata = 64'hA5;
    op_valid = 1'b1; csr_op = CSR_RW; src = 64'h11; dst_is_x0 = 1'b1;
    rob_tag = 8'd10; #0.2;
    chk(!rd_valid, "rd=x0: no PRF write");
    chk(csr_rd_is_x0, "rd=x0: flag reported");
    chk(csr_write && wb_csr_en, "rd=x0: CSR write still commits");
    chk(rd == 64'hA5, "rd=x0: read value still presented");
    @(posedge clk); #0.2; clear_op();
    dst_is_x0 = 1'b0;

    // ===================================================================
    // 6) 非法 CSR：不写 CSR、不写 rd，报 EXC_ILLEGAL（mtval=inst）
    // ===================================================================
    i_csr_hit     = 1'b0;
    i_csr_illegal = 1'b1;
    inst          = 32'h3050_1073;
    op_valid = 1'b1; csr_op = CSR_RW; src = 64'h5; rob_tag = 8'd11; #0.2;
    chk(!csr_write, "illegal: no CSR write");
    chk(!rd_valid, "illegal: no rd write");
    chk(!wb_csr_en && !fcsr_we, "illegal: no w3 sideband");
    chk(wb_valid, "illegal: still completes (with exception)");
    chk(exc_valid && (exc_cause == EXC_ILLEGAL), "illegal: EXC_ILLEGAL");
    chk(exc_tval == VA_W'(inst), "illegal: mtval = inst");
    chk(ser_done, "illegal: serial op completes");
    @(posedge clk); #0.2; clear_op();
    i_csr_hit = 1'b1; i_csr_illegal = 1'b0;

    // ===================================================================
    // 6b) 写只读 CSR（csr[11:10]=11）：E1 必须报 EXC_ILLEGAL
    //     探针口用 CSR_NOP 读，csr 侧 `wr_is_write` 项看不到 → 必须在本单元判。
    //     覆盖 csrrw（真写）、csrrs/csrrc（源非 0）、csrrs 源为 0（只读形态，合法）。
    // ===================================================================
    csr_addr = 12'hF14;                        // mhartid：只读、M-only
    inst     = 32'hF1409073;                   // csrw mhartid, x0（rs1=x0 仍是写）
    op_valid = 1'b1; fu = FU_CSR; csr_op = CSR_RW; src = 64'd0; rob_tag = 8'd30; #0.2;
    chk(exc_valid && (exc_cause == EXC_ILLEGAL), "RO write (csrw rs1=x0): illegal");
    chk(exc_tval == VA_W'(inst), "RO write: mtval = inst");
    chk(!csr_write && !wb_csr_en, "RO write: no CSR write");
    @(posedge clk); #0.2; clear_op();

    inst     = 32'hF142A073;                   // csrs mhartid, t0（src != 0）
    op_valid = 1'b1; fu = FU_CSR; csr_op = CSR_RS; src = 64'h1; rob_tag = 8'd31; #0.2;
    chk(exc_valid && (exc_cause == EXC_ILLEGAL), "RO write (csrs src!=0): illegal");
    @(posedge clk); #0.2; clear_op();

    // 只读形态（csrrs rd, mhartid, x0）是**合法读**，不得报例外
    inst     = 32'hF1402573;                   // csrr a0, mhartid
    op_valid = 1'b1; fu = FU_CSR; csr_op = CSR_RS; src = 64'd0; rob_tag = 8'd32; #0.2;
    chk(!exc_valid, "RO read (csrrs src=0): legal");
    chk(!csr_write, "RO read: no CSR write");
    @(posedge clk); #0.2; clear_op();
    csr_addr = CSR_MSTATUS;

    // ===================================================================
    // 7) mret / sret / wfi / ebreak / dret 完成脉冲与特权检查
    // ===================================================================
    op_valid = 1'b1; fu = FU_SYS; is_mret = 1'b1; rob_tag = 8'd12; #0.2;
    chk(xret_valid && !xret_sret, "mret(M): xret pulse");
    chk(!rd_valid && wb_valid && ser_done, "mret: completes without rd");
    chk(!exc_valid, "mret(M): legal");
    @(posedge clk); #0.2; clear_op();

    prv = PRV_S;
    op_valid = 1'b1; fu = FU_SYS; is_mret = 1'b1; rob_tag = 8'd13; #0.2;
    chk(!xret_valid && exc_valid && (exc_cause == EXC_ILLEGAL),
        "mret(S): illegal -> no xret pulse");
    @(posedge clk); #0.2; clear_op();

    op_valid = 1'b1; fu = FU_SYS; is_sret = 1'b1; rob_tag = 8'd14; #0.2;
    chk(xret_valid && xret_sret, "sret(S,TSR=0): xret_sret pulse");
    chk(!exc_valid, "sret(S,TSR=0): legal");
    @(posedge clk); #0.2; clear_op();

    mstatus[MS_TSR] = 1'b1;
    op_valid = 1'b1; fu = FU_SYS; is_sret = 1'b1; rob_tag = 8'd15; #0.2;
    chk(!xret_valid && exc_valid && (exc_cause == EXC_ILLEGAL),
        "sret(S,TSR=1): illegal");
    @(posedge clk); #0.2; clear_op();
    mstatus = 64'd0;

    prv = PRV_M;
    op_valid = 1'b1; fu = FU_SYS; is_wfi = 1'b1; rob_tag = 8'd16; #0.2;
    chk(wfi_o && !exc_valid, "wfi(M): pulse, no exception");
    @(posedge clk); #0.2; clear_op();

    prv = PRV_S; mstatus[MS_TW] = 1'b1;
    op_valid = 1'b1; fu = FU_SYS; is_wfi = 1'b1; rob_tag = 8'd17; #0.2;
    chk(!wfi_o && exc_valid && (exc_cause == EXC_ILLEGAL), "wfi(S,TW=1): illegal");
    @(posedge clk); #0.2; clear_op();

    // U 态 wfi：规范恒非法，与 TW 无关（I-224）
    prv = PRV_U; mstatus[MS_TW] = 1'b0;
    op_valid = 1'b1; fu = FU_SYS; is_wfi = 1'b1; rob_tag = 8'd28; #0.2;
    chk(!wfi_o && exc_valid && (exc_cause == EXC_ILLEGAL), "wfi(U,TW=0): illegal");
    @(posedge clk); #0.2; clear_op();
    mstatus[MS_TW] = 1'b1;
    op_valid = 1'b1; fu = FU_SYS; is_wfi = 1'b1; rob_tag = 8'd29; #0.2;
    chk(!wfi_o && exc_valid && (exc_cause == EXC_ILLEGAL), "wfi(U,TW=1): illegal");
    @(posedge clk); #0.2; clear_op();

    // 负向：S 态 TW=0 合法
    prv = PRV_S; mstatus = 64'd0;
    op_valid = 1'b1; fu = FU_SYS; is_wfi = 1'b1; rob_tag = 8'd30; #0.2;
    chk(wfi_o && !exc_valid, "wfi(S,TW=0): legal");
    @(posedge clk); #0.2; clear_op();
    mstatus = 64'd0; prv = PRV_M;

    pc = VA_W'(48'h8000_0100);
    op_valid = 1'b1; fu = FU_SYS; is_ebreak = 1'b1; rob_tag = 8'd18; #0.2;
    chk(ebreak_o && wb_valid && ser_done, "ebreak: pulse + completion");
    chk(exc_valid && (exc_cause == EXC_BREAKPOINT) && (exc_tval == pc),
        "ebreak: EXC_BREAKPOINT with mtval=pc");
    @(posedge clk); #0.2; clear_op();

    op_valid = 1'b1; fu = FU_SYS; is_dret = 1'b1; rob_tag = 8'd19; #0.2;
    chk(dret_o && !exc_valid, "dret: pulse");
    @(posedge clk); #0.2; clear_op();

    // 解码期异常透传（ecall）
    op_valid = 1'b1; fu = FU_SYS; dec_exc_valid = 1'b1;
    dec_exc_cause = EXC_ECALL_M; dec_exc_tval = '0; rob_tag = 8'd20; #0.2;
    chk(exc_valid && (exc_cause == EXC_ECALL_M), "decode exception forwarded");
    @(posedge clk); #0.2; clear_op();
    dec_exc_valid = 1'b0;

    // ---- 执行期 ecall（uop 无字段，core_top 用 inst 判定后走 is_ecall_i）----
    // cause 由执行时的特权级决定：M=11 / S=9 / U=8，mtval=0。
    inst = 32'h0000_0073;
    pc   = VA_W'(48'h8000_0200);
    prv  = PRV_M;
    op_valid = 1'b1; fu = FU_SYS; is_ecall = 1'b1; rob_tag = 8'd22; #0.2;
    chk(exc_valid && (exc_cause == EXC_ECALL_M), "ecall(M): cause 11");
    chk(exc_tval == '0, "ecall: mtval = 0");
    chk(wb_valid && ser_done, "ecall: single-cycle completion with exception");
    @(posedge clk); #0.2; clear_op();
    prv = PRV_S;
    op_valid = 1'b1; fu = FU_SYS; is_ecall = 1'b1; rob_tag = 8'd23; #0.2;
    chk(exc_valid && (exc_cause == EXC_ECALL_S), "ecall(S): cause 9");
    @(posedge clk); #0.2; clear_op();
    prv = PRV_U;
    op_valid = 1'b1; fu = FU_SYS; is_ecall = 1'b1; rob_tag = 8'd24; #0.2;
    chk(exc_valid && (exc_cause == EXC_ECALL_U), "ecall(U): cause 8");
    @(posedge clk); #0.2; clear_op();
    prv = PRV_M;

    // ===================================================================
    // 8) fence：排空未满足时保持 ser_req，满足后单拍 ser_done
    // ===================================================================
    sq_empty = 1'b0; fence_ack_in = 1'b0;
    op_valid = 1'b1; fu = FU_SYS; is_fence_inst = 1'b1; rob_tag = 8'd21; #0.2;
    chk(ser_req && !ser_done && !wb_valid, "fence: ser_req held, no completion");
    chk(fence_req && !fence_ack_o, "fence: drain requested, not acked");
    sq_empty = 1'b1;    // SQ 排空但一致性 ack 未到
    #0.2;
    chk(!ser_done && !fence_ack_o, "fence: needs both sq_empty and ack");
    fence_ack_in = 1'b1;
    #0.2;
    chk(ser_done && fence_ack_o && wb_valid, "fence: completes when drained");
    @(posedge clk); #0.2;
    chk(!ser_done, "fence: single-cycle completion");
    clear_op();

    // ===================================================================
    // 9) 背靠背串行化：tag 5 → tag 6 连续两拍各完成一次（无死拍）
    // ===================================================================
    i_csr_rdata = 64'h0;
    op_valid = 1'b1; csr_op = CSR_RW; csr_addr = CSR_MSCRATCH; src = 64'hA;
    rob_tag = 8'd5; #0.2;
    chk(ser_done && wb_valid, "b2b: op A fires");
    @(posedge clk); #0.1;
    csr_addr = CSR_MEPC; src = 64'hB; rob_tag = 8'd6;
    #0.1;
    chk(ser_done && wb_valid, "b2b: op B fires next cycle (no dead cycle)");
    @(posedge clk); #0.2;
    chk(!ser_done, "b2b: op B not re-fired");
    clear_op();

    // ===================================================================
    // 10) ROB head 门控与 flush 撤回
    // ===================================================================
    is_rob_head = 1'b0;
    op_valid = 1'b1; csr_op = CSR_RW; csr_addr = CSR_MSCRATCH; src = 64'hC;
    rob_tag = 8'd7; #0.2;
    chk(!ser_done && !wb_valid && !wb_csr_en, "not head: no completion");
    chk(ser_req, "not head: ser_req held");
    is_rob_head = 1'b1; flush = 1'b1; #0.2;
    chk(!ser_done && !wb_valid && !ser_req, "flush: cancels completion/req");
    @(posedge clk); #0.1;
    flush = 1'b0; #0.1;
    chk(ser_done && wb_valid, "flush released: completes");
    @(posedge clk); #0.2; clear_op();

    // ===================================================================
    // 11) fcsr / fflags / frm 写契约（I-143：走 CSR 文件，旧 FPU 侧带无对端）
    // ===================================================================
    op_valid = 1'b1; csr_op = CSR_RW; csr_addr = CSR_FCSR; src = 64'h2A;
    rob_tag = 8'd22; #0.2;
    chk(fcsr_we && wb_fcsr_en, "fcsr: write requested on both ports");
    chk(csr_write && wb_csr_en, "fcsr: routed to CSR file (I-143)");
    chk(fcsr_wdata == {56'd0, 3'd1, 5'h0A}, "fcsr: merged frm/fflags");
    chk(frm_o == 3'd1, "fcsr: frm output");
    chk(wb_fcsr_wdata == fcsr_wdata, "fcsr: w3 sideband matches");
    @(posedge clk); #0.2; clear_op();

    csr_addr = CSR_FRM; src = 64'd5; rob_tag = 8'd23;
    op_valid = 1'b1; #0.2;
    chk(fcsr_we && (fcsr_wdata == {56'd0, 3'd5, 5'h15}),
        "frm: only frm updated (fflags preserved)");
    @(posedge clk); #0.2; clear_op();

    csr_addr = CSR_FRM; src = 64'd1; rob_tag = 8'd23;   // 越界 frm 值按 WARL 直通
    op_valid = 1'b1; #0.2;
    chk(fcsr_wdata == {56'd0, 3'd1, 5'h15}, "frm: next frm write merges");
    @(posedge clk); #0.2; clear_op();

    csr_addr = CSR_FFLAGS; src = 64'h1F; rob_tag = 8'd24;
    op_valid = 1'b1; #0.2;
    chk(fcsr_wdata == {56'd0, i_frm, 5'h1F},
        "fflags: only fflags updated (frm preserved)");
    @(posedge clk); #0.2; clear_op();

    // CSRRL 形态：fflags 用 rdata|src 合并
    i_csr_rdata = 64'h01; csr_addr = CSR_FFLAGS; csr_op = CSR_RS; src = 64'h04;
    rob_tag = 8'd25; op_valid = 1'b1; #0.2;
    chk(fcsr_wdata == {56'd0, i_frm, 5'h05}, "fflags: RS merge");
    @(posedge clk); #0.2; clear_op();

    $display("TB ex_sys: PASS %0d, FAIL %0d", checks - errors, errors);
    if (errors == 0) $display("PASS tb_ex_sys");
    else             $display("FAILED tb_ex_sys");
    $finish;
  end

endmodule
