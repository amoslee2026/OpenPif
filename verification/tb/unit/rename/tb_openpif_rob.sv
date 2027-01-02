// tb_openpif_rob.sv — ROB 单元 TB：分发/完成/退休组形成/异常截断/flush/x0
`timescale 1ns/1ps
module tb_openpif_rob;
  import openpif_params_pkg::*;
  import openpif_types_pkg::*;
  import openpif_rename_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  int n_ret;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic [CORE_WIDTH-1:0]   disp_valid;
  rob_word_t [CORE_WIDTH-1:0] disp_entry;
  logic [8:0]              rob_count;
  logic                    rob_full, rob_empty;
  logic [7:0]              wb_valid;
  logic [7:0][7:0]         wb_tag;
  logic [7:0][4:0]         wb_fflags;
  logic [7:0]              wb_exc_valid;
  logic [7:0][4:0]         wb_exc_cause;
  logic [7:0][38:0]        wb_exc_tval;
  logic [7:0]              wb_ser_done, wb_csr_en;
  logic [7:0][63:0]        wb_csr_wdata;
  logic                    wb_ready, ret_ready;
  logic [CORE_WIDTH-1:0]   ret_valid;
  rob_entry_t [CORE_WIDTH-1:0] ret_entry;
  logic [CORE_WIDTH-1:0][2:0] ret_free_en;
  logic [CORE_WIDTH-1:0][2:0][8:0] ret_free_preg;
  logic [CORE_WIDTH-1:0][2:0] ret_dst_is_fp;
  logic [CORE_WIDTH-1:0]   ret_store_commit;
  logic                    ret_csr_req;
  logic [11:0]             ret_csr_addr;
  logic [63:0]             ret_csr_wdata;
  logic [NUM_W-1:0]        ret_num;
  logic                    instret_en, retire_stall;
  logic [38:0]             empty_pc, ret_next_pc;
  logic                    exc_commit;
  logic [LANE_W-1:0]       exc_lane;
  logic [38:0]             exc_pc;
  logic [4:0]              exc_cause;
  logic [38:0]             exc_tval;
  // I-110：int 侧 12 个写口（0..5 = 主目的，6..11 = 第二目的）
  logic [11:0]             am_int_en;
  logic [11:0][4:0]        am_int_arch;
  logic [11:0][8:0]        am_int_preg;
  logic [CORE_WIDTH-1:0]   am_fp_en;
  logic [CORE_WIDTH-1:0][4:0] am_fp_arch;
  logic [CORE_WIDTH-1:0][8:0] am_fp_preg;
  logic                    flush_valid;
  logic [1:0]              flush_kind;
  logic                    flush_br_valid;   // E1 分支解析的部分截断（ROB 提交夹紧用）
  logic [7:0]              flush_tag;
  logic [38:0]             flush_pc;        // I-180：本次 flush 的 arch next-PC
  logic [8:0]              rob_head_ext, rob_tail_ext;

  openpif_rob dut (
      .clk_i (clk), .rst_n (rst_n),
      .disp_valid_i (disp_valid), .disp_entry_i (disp_entry),
      .rob_count_o (rob_count), .rob_full_o (rob_full),
      .wb_valid_i (wb_valid), .wb_tag_i (wb_tag), .wb_fflags_i (wb_fflags),
      .wb_exc_valid_i (wb_exc_valid), .wb_exc_cause_i (wb_exc_cause),
      .wb_exc_tval_i (wb_exc_tval), .wb_ser_done_i (wb_ser_done),
      .wb_csr_en_i (wb_csr_en), .wb_csr_wdata_i (wb_csr_wdata), .wb_ready_o (wb_ready),
      .ret_ready_i (ret_ready), .ret_valid_o (ret_valid), .ret_entry_o (ret_entry),
      .ret_free_en_o (ret_free_en), .ret_free_preg_o (ret_free_preg),
      .ret_dst_is_fp_o (ret_dst_is_fp), .ret_store_commit_o (ret_store_commit),
      .ret_csr_req_o (ret_csr_req), .ret_csr_addr_o (ret_csr_addr),
      .ret_csr_wdata_o (ret_csr_wdata), .ret_num_o (ret_num),
      .instret_en_o (instret_en), .retire_stall_o (retire_stall),
      .empty_pc_i (empty_pc), .ret_next_pc_o (ret_next_pc),
      .flush_pc_i (flush_pc),
      .exc_commit_o (exc_commit), .exc_lane_o (exc_lane), .exc_pc_o (exc_pc),
      .exc_cause_o (exc_cause), .exc_tval_o (exc_tval),
      .am_int_en_o (am_int_en), .am_int_arch_o (am_int_arch), .am_int_preg_o (am_int_preg),
      .am_fp_en_o (am_fp_en), .am_fp_arch_o (am_fp_arch), .am_fp_preg_o (am_fp_preg),
      .flush_br_valid_i (flush_br_valid),
      .flush_valid_i (flush_valid), .flush_kind_i (flush_kind), .flush_tag_i (flush_tag),
      .rob_empty_o (rob_empty), .rob_head_ext_o (rob_head_ext), .rob_tail_ext_o (rob_tail_ext)
  );

  function automatic rob_word_t mk(input logic [7:0] tag, input logic [38:0] pc,
                                   input logic [4:0] darch, input logic [8:0] dpreg,
                                   input logic [8:0] opreg,
                                   input bit store, input bit ser, input bit fp,
                                   // I-110：第二整数目的（`th.ldd` 的 rd2）
                                   input bit has2 = 1'b0,
                                   input logic [4:0] darch2 = 5'd0,
                                   input logic [8:0] dpreg2 = 9'd0,
                                   input logic [8:0] opreg2 = 9'd0);
    rob_word_t e;
    e = '0;
    e.valid       = 1'b1;
    e.rob_tag     = tag;
    e.pc          = pc;
    e.inst        = 32'h0000_0013;
    e.dst_arch[0] = darch;
    e.dst_preg    = dpreg;
    e.old_preg[0] = opreg;
    e.is_store    = store;
    e.serializing = ser;
    e.dst_is_fp   = fp;
    // "无派发期异常" 的哨兵：dispatch 侧写 EXC_NONE（31），ROB 用它区分
    // "译码期异常（非法/取指异常）在派发时直接置完成" 与普通项。
    e.exc_cause   = EXC_NONE;
    if (has2) begin
      e.dst_arch[1] = darch2;
      e.dst_preg2   = dpreg2;
      e.old_preg[1] = opreg2;
    end
    return e;
  endfunction

  task automatic clear_inputs();
    disp_valid = '0; disp_entry = '0;
    wb_valid = '0; wb_tag = '0; wb_fflags = '0; wb_exc_valid = '0;
    wb_exc_cause = '0; wb_exc_tval = '0; wb_ser_done = '0;
    wb_csr_en = '0; wb_csr_wdata = '0;
    ret_ready = 1'b1; flush_valid = 1'b0; flush_kind = 2'b00; flush_tag = 8'd0;
    flush_br_valid = 1'b0; flush_pc = 39'hBADC0DE;
    empty_pc = 39'hC0DE;
    @(negedge clk);
  endtask

  // dispatch→完成→退休 各 1 项（用于把 head 推到指定 tag，驱动延续性用例）
  task automatic step_one(input logic [38:0] pc);
    @(negedge clk);
    disp_valid = 6'b000001;
    disp_entry[0] = mk(rob_tail_ext[7:0], pc, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    @(negedge clk);
    disp_valid = '0;
    wb_valid = 6'b000001; wb_tag[0] = rob_head_ext[7:0];
    @(negedge clk);
    wb_valid = 6'b000000;
  endtask

  // 一条「顺序型串行指令」（CSR/sfence：serializing=1、32 bit 编码）dispatch→完成；
  // 返回时提交组已在当前拍形成（调用者立刻检查 ret_next_pc / ret_num）。
  // `pc` 给出该指令的 pc，`addr` 是 CSR 地址（非 CSR 传 12'h0 且 `is_csr_en=0`）。
  task automatic ser_step(input logic [38:0] pc, input logic [11:0] addr,
                          input bit is_csr_en, input logic [31:0] inst,
                          input bit is_mret_en = 1'b0);
    logic [7:0] h0;
    h0 = rob_tail_ext[7:0];
    @(negedge clk);
    disp_entry[0] = mk(h0, pc, 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
    disp_entry[0].inst     = inst;
    disp_entry[0].is_csr   = is_csr_en;
    disp_entry[0].is_mret  = is_mret_en;
    disp_entry[0].csr_addr = addr;
    disp_valid = 6'b000001;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    @(negedge clk);
    wb_valid       = 8'b0000_0001;
    wb_tag[0]      = h0;
    wb_csr_en[0]   = is_csr_en;
    wb_csr_wdata[0] = 64'h1234_5678_9ABC_DEF0;
    wb_ser_done[0] = 1'b1;
    @(negedge clk);
    wb_valid = '0; wb_csr_en = '0; wb_ser_done = '0;
    #0.1;
  endtask

  initial begin
    clear_inputs();
    repeat (2) @(negedge clk);
    rst_n = 1'b1;
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "empty after reset");

    // ---- 分发两个条目 -------------------------------------------------
    @(negedge clk);
    disp_entry[0] = mk(8'd0, 39'h1000, 5'd5, 9'd100, 9'd5, 1'b0, 1'b0, 1'b0);
    disp_entry[1] = mk(8'd1, 39'h1004, 5'd0, 9'd0,   9'd0, 1'b1, 1'b0, 1'b0);
    disp_valid = 6'b000011;
    @(negedge clk); #0.1;
    chk(rob_count === 9'd2, "count after 2 dispatch");
    chk(rob_tail_ext === 9'd2, "tail advanced");
    chk(rob_head_ext === 9'd0, "head still 0");
    clear_inputs();

    // ---- 未完成时不退休 ----------------------------------------------
    #0.1;
    chk(ret_num === 3'd0, "no retire before completion");
    chk(retire_stall === 1'b1, "retire stall while head incomplete");

    // ---- 完成 lane0 后退休 -------------------------------------------
    @(negedge clk);
    wb_valid = 6'b000001; wb_tag[0] = 8'd0; wb_fflags[0] = 5'd3;
    @(negedge clk); #0.1;
    chk(ret_valid[0] === 1'b1, "head lane retires");
    chk(ret_num === 3'd1, "one retire");
    chk(ret_entry[0].pc === 39'h1000, "retire pc");
    chk(ret_entry[0].fflags === 5'd3, "fflags forwarded");
    chk(ret_free_en[0][0] === 1'b1 && ret_free_preg[0][0] === 9'd5, "old preg freed");
    chk(am_int_en[0] === 1'b1, "am_rat write strobe for x5");
    clear_inputs();

    @(negedge clk);
    chk(rob_head_ext === 9'd1, "head advanced to 1");
    chk(rob_count === 9'd1, "count 1 after retire");

    // ---- store 单独成组 ----------------------------------------------
    @(negedge clk);
    wb_valid = 6'b000010; wb_tag[1] = 8'd1;
    @(negedge clk); #0.1;
    chk(ret_num === 3'd1, "store retires one per group");
    chk(ret_store_commit[0] === 1'b1, "store commit strobe");
    chk(ret_free_en[0] === 3'b000, "store has no dst to free");
    clear_inputs();
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "ROB drained");

    // ---- 异常：lane0 提交，lane1 截断 ---------------------------------
    @(negedge clk);
    disp_entry[0] = mk(8'd2, 39'h2000, 5'd6, 9'd101, 9'd6, 1'b0, 1'b0, 1'b0);
    disp_entry[1] = mk(8'd3, 39'h2004, 5'd7, 9'd102, 9'd7, 1'b0, 1'b0, 1'b0);
    disp_valid = 6'b000011;
    @(negedge clk);
    clear_inputs();
    @(negedge clk);
    wb_valid = 6'b000011; wb_tag[0] = 8'd2; wb_tag[1] = 8'd3;
    wb_exc_valid[1] = 1'b1; wb_exc_cause[1] = 5'd15; wb_exc_tval[1] = 39'hdead;
    @(negedge clk); #0.1;
    chk(ret_num === 3'd1, "exception lane truncates group (lane0 only)");
    chk(exc_commit === 1'b1, "exception commit asserted");
    chk(exc_lane === 3'd1, "exception lane index");
    chk(exc_pc === 39'h2004, "exception pc");
    chk(exc_cause === 5'd15, "exception cause");
    chk(exc_tval === 39'hdead, "exception tval");
    chk(ret_valid[1] === 1'b0, "faulting lane not retired");
    clear_inputs();
    // 全截断清空故障项
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "full flush empties ROB");
    clear_inputs();

    // ---- 部分截断：flush_tag 之后丢弃（tag 为全局 8 b，从当前 head 起）----
    @(negedge clk);
    for (int i = 0; i < 4; i++) disp_entry[i] = mk(8'(3 + i), 39'h3000 + 39'(i*4), 5'd8,
                                                  9'(110 + i), 9'(8 + i), 1'b0, 1'b0, 1'b0);
    disp_valid = 6'b001111;
    @(negedge clk);
    clear_inputs();
    @(negedge clk); #0.1;
    chk(rob_count === 9'd4, "4 entries queued");
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b01; flush_tag = 8'd4; flush_br_valid = 1'b1;
    @(negedge clk); #0.1;
    chk(rob_count === 9'd2, "partial flush keeps up to flush_tag");
    chk(rob_tail_ext === 9'd5, "tail truncated to tag+1");
    clear_inputs();

    // ---- x0 不释放 ----------------------------------------------------
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;   // 清空后再单独测 x0
    @(negedge clk);
    clear_inputs();
    chk(rob_count === 9'd0, "flush before x0 test");
    @(negedge clk);
    disp_entry[0] = mk(8'd3, 39'h4000, 5'd0, 9'd0, 9'd77, 1'b0, 1'b0, 1'b0);
    disp_valid = 6'b000001;
    @(negedge clk);
    clear_inputs();
    @(negedge clk);
    wb_valid = 6'b000001; wb_tag[0] = 8'd3;
    @(negedge clk); #0.1;
    chk(ret_num === 3'd1, "x0-arch entry retires");
    chk(ret_free_en[0] === 3'b000, "x0 dst not freed");
    chk(am_int_en[0] === 1'b0, "x0 no am_rat write");
    clear_inputs();

    // =================================================================
    // 中断 epc：ret_next_pc_o = rob[head+commit_n].pc
    //   commit_n < count → 阵列项；提交后 ROB 空 → 同拍 staging 项 / empty_pc
    // =================================================================
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    chk(rob_count === 9'd0, "empty before epc tests");

    // 把 head 推到 tag=255（逐条 dispatch→完成→退休），用于 255→0 环绕
    n_ret = 8'd255 - rob_head_ext[7:0];
    for (int i = 0; i < n_ret; i++) step_one(39'h1000 + 39'(i*4));
    @(negedge clk); #0.1;
    chk(rob_head_ext[7:0] === 8'd255, "head parked at tag 255");
    chk(rob_count === 9'd0, "drained before wrap test");

    // 环绕：tag 255,0,1,2,3,4,5 共 7 项，PC = 0x5000 + 4i
    @(negedge clk);
    for (int i = 0; i < CORE_WIDTH; i++)
      disp_entry[i] = mk(8'(255 + i), 39'h5000 + 39'(i*4), 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    disp_valid = '1;
    @(negedge clk);
    disp_valid = 6'b000001;
    // CORE_WIDTH+1 项时的"多出来那一项"：tag/PC 都从环绕点派生（6 宽 → tag5/0x5018）
    disp_entry[0] = mk(8'(255 + CORE_WIDTH), 39'h5000 + 39'(CORE_WIDTH*4),
                       5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(rob_count === 9'(CORE_WIDTH+1), "CORE_WIDTH+1 entries queued across tag wrap");
    chk(ret_num === 3'd0, "0 commits while all incomplete");
    chk(ret_next_pc === 39'h5000, "next pc after 0 commits = rob[head] (tag 255)");

    @(negedge clk);
    for (int i = 0; i < CORE_WIDTH; i++) begin
      wb_valid[i] = 1'b1;
      wb_tag[i]   = 8'(255 + i);
    end
    @(negedge clk);
    wb_valid = 6'b000000;
    #0.1;
    chk(ret_num === NUM_W'(CORE_WIDTH), "CORE_WIDTH commits across tag wrap");
    chk(ret_next_pc === 39'h5000 + 39'(CORE_WIDTH*4),
        "next pc after CORE_WIDTH commits = rob[head+CORE_WIDTH] (wrap)");

    @(negedge clk);
    chk(rob_count === 9'd1, "one entry left after 6 commits");
    chk(ret_next_pc === 39'h5000 + 39'(CORE_WIDTH*4),
        "next pc after wrap commits = rob[head] (extra entry)");
    wb_valid = '0; wb_valid[0] = 1'b1; wb_tag[0] = 8'(255 + CORE_WIDTH);
    @(negedge clk);
    wb_valid = 6'b000000;
    #0.1;
    chk(ret_num === 3'd1, "last wrapped entry retires");
    chk(ret_next_pc === 39'h5000 + 39'((CORE_WIDTH + 1)*4), "next pc = last committed pc+len when the group drains the ROB");
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "ROB drained after wrap test");
    chk(ret_next_pc === 39'h5000 + 39'((CORE_WIDTH + 1)*4), "next pc keeps last committed pc+len when idle and empty");

    // 非环绕：8 项（PC 0x6000 + 4i）→ 0 / 1 / 6 提交
    @(negedge clk);
    for (int i = 0; i < CORE_WIDTH; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'h6000 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b0, 1'b0);
    disp_valid = '1;
    @(negedge clk);
    for (int i = 0; i < 2; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'h6018 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b0, 1'b0);
    disp_valid = 6'b000011;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(rob_count === 9'(CORE_WIDTH+2), "CORE_WIDTH+2 entries queued");
    chk(ret_num === 3'd0, "no commit while incomplete");
    chk(ret_next_pc === 39'h6000, "next pc after 0 commits (non-wrap)");

    @(negedge clk);
    wb_valid = 6'b000001; wb_tag[0] = rob_head_ext[7:0];
    @(negedge clk);
    wb_valid = 6'b000000;
    #0.1;
    chk(ret_num === 3'd1, "1 commit with lane1 incomplete");
    chk(ret_next_pc === 39'h6004, "next pc after 1 commit = rob[head+1]");

    @(negedge clk);
    for (int i = 0; i < CORE_WIDTH; i++) begin
      wb_valid[i] = 1'b1;
      wb_tag[i]   = rob_head_ext[7:0] + 8'(i);
    end
    @(negedge clk);
    wb_valid = 6'b000000;
    #0.1;
    chk(ret_num === NUM_W'(CORE_WIDTH), "CORE_WIDTH commits in one group");
    chk(ret_next_pc === 39'h601C, "next pc after 6 commits = rob[head+6]");

    @(negedge clk); #0.1;
    chk(rob_count === 9'd1, "one entry left");
    chk(ret_next_pc === 39'h601C, "next pc = rob[head] for the incomplete last entry");
    wb_valid = 6'b000001; wb_tag[0] = rob_head_ext[7:0];
    @(negedge clk);
    wb_valid = 6'b000000;
    #0.1;
    chk(ret_num === 3'd1, "last entry retires");
    chk(ret_next_pc === 39'h6020, "next pc = last committed pc+len on drain (non-wrap)");

    // 提交后 ROB 空、同拍 staging 新项：取新项的 PC（重放点），不是 pcgen 当前 PC
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "empty before staging test");
    @(negedge clk);
    disp_valid = 6'b000001;
    disp_entry[0] = mk(rob_tail_ext[7:0], 39'h7000, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(rob_count === 9'd1, "A staged");
    chk(ret_next_pc === 39'h7000, "next pc = rob[head] for incomplete A");
    wb_valid = 6'b000001; wb_tag[0] = rob_head_ext[7:0];
    @(negedge clk);
    disp_valid = 6'b000001;
    disp_entry[0] = mk(rob_tail_ext[7:0], 39'h7004, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    wb_valid = 6'b000000;
    #0.1;
    chk(ret_num === 3'd1, "A commits while B stages");
    chk(ret_next_pc === 39'h7004, "next pc = staged B when the group drains the ROB");
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(rob_count === 9'd1, "B alone in ROB");
    chk(ret_next_pc === 39'h7004, "next pc = B (rob[head]) after A retires");

    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "flush empties before final check");
    // I-180 第 3 档：flush 清空 ROB 后、前端还没 dispatch 过 ⇒ epc = flush 的重定向目标
    // （pcgen 的取指 PC 此时可能已越过它，也可能还停在错路径上）。
    chk(ret_next_pc === flush_pc, "next pc after flush = redirect target (I-180 tier 3)");

    // =================================================================
    // I-180 定向：在飞 mispredict 与退休同拍
    //   场景（= 官方 sleep 的失败窗口）：ROB 里两项 = `ret`（PC 0x8000，flush 点）
    //   与它的**顺序后继**（PC 0x8004，错路径）。两项本拍都已完成；`ret` 提交的
    //   同拍 flush_ctrl 广播它的 mispredict（kind=01），redirect 目标 0x9000。
    //   旧档 "rob[head+commit_n].pc" 会给出 0x8004（错路径的 fall-through）→
    //   `mret` 后从错 PC 重放（实测 mcause=2 illegal）。正确值 = 0x9000。
    //   反向：截断点比候选**年轻**（普通 E1 解析、分支还没到 head）⇒ 仍走 ROB 项。
    // =================================================================
    @(negedge clk);
    chk(rob_count === 9'd0, "I-180: empty before directed test");
    for (int i = 0; i < 3; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'h8000 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b0, 1'b0);
    disp_valid = 6'b000111;
    @(negedge clk);
    disp_valid = '0;
    wb_valid = 6'b000001; wb_tag[0] = rob_head_ext[7:0];   // 只完成 head
    @(negedge clk);
    wb_valid = 6'b000000;
    // ---- 反向档：flush 点 = 候选自身（分支还没到 head）⇒ epc 仍是 ROB 项 ----
    flush_pc = 39'h9000;
    flush_valid = 1'b1; flush_kind = 2'b01; flush_br_valid = 1'b1;
    flush_tag = rob_head_ext[7:0] + 8'd1;      // = 分支自身（未提交的 head+1）
    #0.1;
    chk(ret_num === 3'd1, "I-180: incomplete branch clamps the group");
    chk(ret_next_pc === 39'h8004,
        "I-180: ordinary E1 resolve keeps the ROB pc (branch itself)");
    @(negedge clk);
    flush_valid = 1'b0; flush_br_valid = 1'b0;
    #0.1;
    chk(rob_count === 9'd1, "I-180: partial flush keeps up to the branch tag");

    // ---- 冲突档：flush 点 = 本拍最后一条提交 lane，候选是它的顺序后继 ----
    // 先全截断清空（上一步留下了分支那一项）
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    chk(rob_count === 9'd0, "I-180: empty before the hazard sub-case");
    @(negedge clk);
    for (int i = 0; i < 2; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'h8000 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b0, 1'b0);
    disp_valid = 6'b000011;
    @(negedge clk);
    disp_valid = '0;
    for (int i = 0; i < 2; i++) begin
      wb_valid[i] = 1'b1; wb_tag[i] = rob_head_ext[7:0] + 8'(i);
    end
    @(negedge clk);
    wb_valid = 6'b000000;
    flush_valid = 1'b1; flush_kind = 2'b01; flush_br_valid = 1'b1;
    flush_tag = rob_head_ext[7:0];              // = 本组最后提交 lane（ret）
    #0.1;
    chk(ret_num === 3'd1, "I-180: commit group clamped to the flush point");
    chk(ret_next_pc === 39'h9000,
        "I-180: epc = redirect target, NOT the dead-path fall-through 0x8004");
    @(negedge clk);
    flush_valid = 1'b0; flush_br_valid = 1'b0;
    #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "I-180: dead-path tail truncated by flush");
    // ---- 第二逃逸窗口：ROB 已空、前端还没把 redirect 目标 dispatch 进来 ----
    //   flush 后的取指 PC 可能已越过 0x9000（F1 同拍被采走）或仍停在错路径 ⇒ 都不能当 epc。
    chk(ret_next_pc === 39'h9000,
        "I-180: epc keeps the redirect target while the ROB is empty and nothing dispatched");
    // 前端送出 redirect 目标那条后，回落到 pcgen（第 3 档的 redir 门控解除）
    @(negedge clk);
    disp_valid = 6'b000001;
    disp_entry[0] = mk(rob_tail_ext[7:0], 39'h9000, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    @(negedge clk);
    disp_valid = '0;
    wb_valid = 6'b000001; wb_tag[0] = rob_head_ext[7:0];
    @(negedge clk);
    wb_valid = 6'b000000;
    @(negedge clk);
    #0.1;
    chk(rob_count === 9'd0, "I-180: dispatched entry drained");
    chk(ret_next_pc === 39'h9000 + 39'd4,
        "I-180: after a dispatch the empty-ROB fallback uses last committed pc+len");


    // =================================================================
    // remap/round-2 回归：8 条完成口 / 无冲突丢失 / 全截断 commit / 环绕 flush
    // =================================================================

    // ---- R1. 8 条完成 lane（含 fw0/fw1 的第 7/8 条）一次交齐 ----------
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    chk(rob_count === 9'd0, "R1: empty before 8-lane test");
    @(negedge clk);
    for (int i = 0; i < CORE_WIDTH; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'h8000 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b0, (i >= 4));
    disp_valid = '1;
    @(negedge clk);
    for (int i = 0; i < 2; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'h8018 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b0, 1'b1);
    disp_valid = 6'b000011;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(rob_count === 9'(CORE_WIDTH+2), "R1: CORE_WIDTH+2 entries queued");
    @(negedge clk);
    for (int w = 0; w < 8; w++) begin
      wb_valid[w] = 1'b1;
      wb_tag[w]   = rob_head_ext[7:0] + 8'(w);
      wb_fflags[w] = (w == 6) ? 5'd9 : 5'd0;
    end
    @(negedge clk);
    wb_valid = '0;
    #0.1;
    chk(ret_num === NUM_W'(CORE_WIDTH), "R1: CORE_WIDTH commits from 8 completion lanes");
    chk(ret_entry[CORE_WIDTH-1].completed === 1'b1, "R1: last committed lane completed");
    // 完成口只有 WB_PORTS(=8) 条：CORE_WIDTH=8 时第 9/10 项要靠下一拍完成；
    // 6 宽时 8 条完成口已覆盖全部 CORE_WIDTH+2=8 项，不能再多走一拍（会提前提交）。
    if (CORE_WIDTH + 2 > 8) begin
      @(negedge clk);
      for (int i = 0; i < 2; i++) begin
        wb_valid[i]  = 1'b1;
        wb_tag[i]    = rob_head_ext[7:0] + 8'(i);
        wb_fflags[i] = 5'd0;
      end
      @(negedge clk);
      wb_valid = '0;
      #0.1;
    end else begin
      @(negedge clk);   // 6 宽：剩余 2 条已完成后在下一拍提交
      #0.1;
    end
    chk(ret_num === 3'd2, "R1: remaining 2 (fp lanes 6/7) complete next group");
    chk(ret_entry[1].completed === 1'b1, "R1: fp completion lane 7 accepted");
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0, "R1: ROB drained");

    // ---- R2. 相隔 4 的两条 CSR 写回必须都保住 wdata（旧实现踩同一槽）---
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    @(negedge clk);
    disp_entry[0] = mk(rob_tail_ext[7:0], 39'h9000, 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
    disp_entry[0].is_csr   = 1'b1;
    disp_entry[0].csr_addr = 12'h003;
    disp_valid = 6'b000001;
    @(negedge clk);
    for (int i = 0; i < 3; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'h9004 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b1, 1'b0);
    disp_valid = 6'b000111;
    @(negedge clk);
    disp_entry[0] = mk(rob_tail_ext[7:0], 39'h9010, 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
    disp_entry[0].is_csr   = 1'b1;
    disp_entry[0].csr_addr = 12'h300;
    disp_valid = 6'b000001;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(rob_count === 9'd5, "R2: 5 entries (CSR at tags 0 and 4) queued");
    begin : r2_csr
      logic [7:0] h0;
      h0 = rob_head_ext[7:0];
      // 两条 CSR 写回同拍到达（相距 4 ⇒ tag[1:0] 相同），必须都能取回
      @(negedge clk);
      wb_valid       = 8'b00000011;
      wb_tag[0]      = h0;
      wb_tag[1]      = h0 + 8'd4;
      wb_csr_en[0]   = 1'b1; wb_csr_wdata[0] = 64'hAAAA_0000_1111_2222;
      wb_csr_en[1]   = 1'b1; wb_csr_wdata[1] = 64'hBBBB_0000_3333_4444;
      wb_ser_done[0] = 1'b1; wb_ser_done[1] = 1'b1;
      @(negedge clk);
      wb_valid = '0; wb_csr_en = '0; wb_ser_done = '0;
      #0.1;
      chk(ret_csr_req === 1'b1, "R2: head CSR requests retire handshake");
      chk(ret_csr_wdata === 64'hAAAA_0000_1111_2222, "R2: first CSR keeps its own wdata");
      @(negedge clk);                 // 提交 tag h0
      #0.1;
      chk(rob_head_ext[7:0] === h0 + 8'd1, "R2: first CSR committed");
      // 中间 3 条（serializing）逐条退休
      @(negedge clk);
      for (int w = 0; w < 3; w++) begin
        wb_valid[w]    = 1'b1;
        wb_tag[w]      = h0 + 8'd1 + 8'(w);
        wb_ser_done[w] = 1'b1;
      end
      @(negedge clk);
      wb_valid = '0; wb_ser_done = '0;
      // 轮询到第二条 CSR 成为 head 的那一拍（它在下一边沿提交）
      for (int i = 0; i < 12; i++) begin
        @(negedge clk); #0.1;
        if (rob_head_ext[7:0] === h0 + 8'd4) begin
          chk(ret_csr_req === 1'b1, "R2: second CSR reaches head");
          chk(ret_csr_wdata === 64'hBBBB_0000_3333_4444, "R2: second CSR keeps its own wdata");
          chk(ret_csr_addr === 12'h300, "R2: second CSR addr");
          break;
        end
      end
      repeat (2) @(negedge clk);
      #0.1;
      chk(rob_count === 9'd0, "R2: ROB drained after both CSR writes");
    end

    // ---- R3. 异常 + 同拍提交（kind=10）：tail 必须落在 head_next -----
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    @(negedge clk);
    for (int i = 0; i < CORE_WIDTH; i++)
      disp_entry[i] = mk(rob_tail_ext[7:0] + 8'(i), 39'hA000 + 39'(i*4), 5'd1, 9'd0, 9'd0,
                         1'b0, 1'b0, 1'b0);
    disp_valid = '1;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    @(negedge clk);
    for (int w = 0; w < 4; w++) begin
      wb_valid[w] = 1'b1;
      wb_tag[w]   = rob_head_ext[7:0] + 8'(w);
    end
    wb_exc_valid[3] = 1'b1; wb_exc_cause[3] = 5'd13; wb_exc_tval[3] = 39'h1234;
    @(negedge clk); #0.1;
    chk(exc_commit === 1'b1 && exc_lane === 3'd3, "R3: exception at lane 3");
    chk(ret_num === 3'd3, "R3: lanes 0..2 commit in the flush cycle");
    chk(exc_cause === 5'd13 && exc_tval === 39'h1234, "R3: WB exception detail reaches retire");
    // 同拍全截断（rename_top 的行为）：flush 与 commit_n=3 在同一拍生效
    flush_valid = 1'b1; flush_kind = 2'b10; flush_tag = 8'd0;
    wb_valid = '0;
    #0.1;
    chk(exc_commit === 1'b1 && ret_num === 3'd3, "R3: exception and flush in the same cycle");
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    chk(rob_count === 9'd0 && rob_empty === 1'b1, "R3: full flush with commit_n>0 leaves ROB empty");
    chk(rob_head_ext === rob_tail_ext, "R3: tail == head after full flush (no 512-k wrap)");
    wb_exc_valid = '0; wb_exc_cause = '0; wb_exc_tval = '0;

    // ---- R7. CSR 侧表满 ⇒ wb_ready 反压；表内 8 条 wdata 仍逐条无损 ------
    begin : r7_ready
      logic [7:0] h0;
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      @(negedge clk);
      h0 = rob_tail_ext[7:0];
      for (int i = 0; i < CORE_WIDTH; i++) begin
        disp_entry[i] = mk(h0 + 8'(i), 39'hA000 + 39'(i*4), 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
        disp_entry[i].is_csr = 1'b1; disp_entry[i].csr_addr = 12'(12'h100 + 12'(i));
      end
      disp_valid = '1;
      @(negedge clk);
      for (int i = 0; i < 3; i++) begin
        disp_entry[i] = mk(h0 + 8'(CORE_WIDTH + i),
                           39'hA000 + 39'(CORE_WIDTH*4 + i*4), 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
        disp_entry[i].is_csr = 1'b1;
        disp_entry[i].csr_addr = 12'(12'h100 + 12'(CORE_WIDTH + i));
      end
      disp_valid = 6'b000111;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(rob_count === 9'(CORE_WIDTH+3), "R7: CORE_WIDTH+3 serializing CSRs queued");
      chk(wb_ready === 1'b1, "R7: completion port ready before side table fills");
      // 8 条完成 lane 同拍全带 CSR 写数据 ⇒ 侧表恰好填满 8 项（本拍不退休）
      @(negedge clk);
      ret_ready = 1'b0;
      wb_valid = 8'hFF;
      for (int w = 0; w < 8; w++) begin
        wb_tag[w]       = h0 + 8'(w);
        wb_csr_en[w]    = 1'b1;
        wb_csr_wdata[w] = {32'hC0DE_0000 + 32'(w), 32'h1234_0000 + 32'(w)};
        wb_ser_done[w]  = 1'b1;
      end
      @(negedge clk);
      wb_valid = '0; wb_csr_en = '0; wb_ser_done = '0;
      // 表已满：本拍是"全部收下"的那一拍（ready 仍为 1），下一拍起无处可放
      @(negedge clk);
      #0.1;
      chk(wb_ready === 1'b0, "R7: wb_ready = backpressure when side table is full");
      chk(ret_csr_req === 1'b0, "R7: nothing commits while ret_ready is low");
      ret_ready = 1'b1;
      begin : r7_drain
        bit [7:0] seen;
        int       idx;
        seen = '0;
        for (int t = 0; t < 10; t++) begin
          #0.1;
          if (ret_csr_req) begin
            idx = int'(ret_csr_addr) - 12'h100;
            chk((idx >= 0) && (idx < 8), "R7: CSR addr within table range");
            chk(ret_csr_wdata === {32'hC0DE_0000 + 32'(idx), 32'h1234_0000 + 32'(idx)},
                "R7: CSR wdata matches its own addr under saturation");
            if ((idx >= 0) && (idx < 8)) seen[idx] = 1'b1;
          end
          if (t == 1) chk(wb_ready === 1'b1, "R7: backpressure released after one commit");
          @(negedge clk);
        end
        chk(seen === 8'hFF, "R7: all 8 saturated CSR entries retired once");
      end
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      chk(wb_ready === 1'b1, "R7: ready restored after flush");
      chk(rob_count === 9'd0, "R7: ROB drained");
    end

    // ---- R8. 同拍两条异常写回：只保留窗口内最老那条的明细（不互相覆盖）----
    begin : r8_exc_collision
      logic [7:0] h0;
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      @(negedge clk);
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0,         39'hB000, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
      disp_entry[1] = mk(h0 + 8'd1,  39'hB004, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
      disp_entry[2] = mk(h0 + 8'd2,  39'hB008, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
      disp_valid = 6'b000111;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      // 两条异常同拍写回（lane1 较老、lane2 较年轻）
      @(negedge clk);
      wb_valid = 8'b00000111;
      for (int w = 0; w < 3; w++) wb_tag[w] = h0 + 8'(w);
      wb_exc_valid[1] = 1'b1; wb_exc_cause[1] = 5'd15; wb_exc_tval[1] = 39'hAAAA;
      wb_exc_valid[2] = 1'b1; wb_exc_cause[2] = 5'd13; wb_exc_tval[2] = 39'hBBBB;
      @(negedge clk);
      wb_valid = '0; wb_exc_valid = '0;
      #0.1;
      chk(exc_commit === 1'b1, "R8: exception commits");
      chk(exc_cause === 5'd15, "R8: oldest exception cause kept");
      chk(exc_tval === 39'hAAAA, "R8: oldest exception tval kept (younger not clobbering)");
      chk(exc_pc === 39'hB004, "R8: oldest exception pc kept");
      chk(exc_lane === 3'd1, "R8: exception lane = oldest");
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      chk(rob_count === 9'd0, "R8: ROB empty after exception flush");
    end

    // ---- R5. `[I, CSR]` 组：CSR 在 lane 1 时握手/写数据必须按该 lane 选 ----
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    begin : r5_csr_lane1
      logic [7:0] h0;
      @(negedge clk);
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0, 39'hD000, 5'd5, 9'd100, 9'd5, 1'b0, 1'b0, 1'b0);
      disp_entry[1] = mk(h0 + 8'd1, 39'hD004, 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
      disp_entry[1].is_csr   = 1'b1;
      disp_entry[1].csr_addr = 12'h304;
      disp_valid = 6'b000011;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      @(negedge clk);
      wb_valid = 8'b00000011;
      wb_tag[0] = h0; wb_tag[1] = h0 + 8'd1;
      wb_csr_en[1] = 1'b1; wb_csr_wdata[1] = 64'h0F0F_1234_5678_9ABC;
      wb_ser_done[1] = 1'b1;
      @(negedge clk);
      wb_valid = '0; wb_csr_en = '0; wb_ser_done = '0;
      #0.1;
      chk(ret_num === 3'd2, "R5: [I, CSR] group commits both lanes");
      chk(ret_csr_req === 1'b1, "R5: CSR at lane 1 still requests commit");
      chk(ret_csr_addr === 12'h304, "R5: CSR at lane 1 address selected");
      chk(ret_csr_wdata === 64'h0F0F_1234_5678_9ABC, "R5: CSR at lane 1 wdata from side table");
      @(negedge clk); #0.1;
      chk(rob_count === 9'd0, "R5: group drained");
    end

    // ---- R6. 两条 CSR 在**相邻两拍**写回（中间无间隔）：都要保住 wdata ----
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    begin : r6_csr_back2back
      logic [7:0] h0;
      @(negedge clk);
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0, 39'hE000, 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
      disp_entry[0].is_csr = 1'b1; disp_entry[0].csr_addr = 12'h001;
      disp_entry[1] = mk(h0 + 8'd1, 39'hE004, 5'd0, 9'd0, 9'd0, 1'b0, 1'b1, 1'b0);
      disp_entry[1].is_csr = 1'b1; disp_entry[1].csr_addr = 12'h002;
      disp_valid = 6'b000011;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      // 相邻两拍各写回一条
      @(negedge clk);
      wb_valid = 8'b00000001; wb_tag[0] = h0;
      wb_csr_en[0] = 1'b1; wb_csr_wdata[0] = 64'hA0A0_A0A0_0000_0001;
      wb_ser_done[0] = 1'b1;
      @(negedge clk);
      #0.1;
      chk(ret_csr_req === 1'b1, "R6: first back-to-back CSR requests commit");
      chk(ret_csr_wdata === 64'hA0A0_A0A0_0000_0001, "R6: first back-to-back CSR wdata");
      wb_valid = 8'b00000001; wb_tag[0] = h0 + 8'd1;
      wb_csr_en[0] = 1'b1; wb_csr_wdata[0] = 64'hB0B0_B0B0_0000_0002;
      wb_ser_done[0] = 1'b1;
      @(negedge clk);
      wb_valid = '0; wb_csr_en = '0; wb_ser_done = '0;
      #0.1;
      chk(ret_csr_req === 1'b1, "R6: second back-to-back CSR requests commit");
      chk(ret_csr_wdata === 64'hB0B0_B0B0_0000_0002, "R6: second back-to-back CSR wdata");
      chk(ret_csr_addr === 12'h002, "R6: second back-to-back CSR addr");
      @(negedge clk); #0.1;
      chk(rob_count === 9'd0, "R6: drained");
    end

    // ---- R4. 环绕时的部分截断：head≈250, 活项 250..255 与 0..4 --------
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    clear_inputs();
    begin : park
      int guard = 0;
      // step_one 的最后一条在第 3 个沿才提交，故停在前一格，再等一拍落到 250
      while ((rob_head_ext[7:0] !== 8'd249) && (guard < 300)) begin
        step_one(39'hB000 + 39'(guard*4));
        guard++;
      end
    end
    @(negedge clk); #0.1;
    @(negedge clk); #0.1;
    chk(rob_head_ext[7:0] === 8'd250, "R4: head parked at tag 250");
    chk(rob_count === 9'd0, "R4: ROB empty at tag 250");
    @(negedge clk);
    // 从 tag 250 填到 255：跨越环绕点的项数固定 = 256-250 = 6（与 CORE_WIDTH 无关）
    for (int i = 0; i < 6; i++)
      disp_entry[i] = mk(8'(250 + i), 39'hC000 + 39'(i*4), 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    disp_valid = 6'b111111;
    @(negedge clk);
    for (int i = 0; i < 5; i++)
      disp_entry[i] = mk(8'(i), 39'hC018 + 39'(i*4), 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
    disp_valid = 6'b011111;
    @(negedge clk);
    disp_valid = '0;
    #0.1;
    chk(rob_count === 9'd11, "R4: 11 entries across wrap");
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b01; flush_tag = 8'd2;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    // 保留到 flush_tag 本身（含）：250..255 + 0..2 = 9 项，只清掉更年轻的 3..4
    chk(rob_count === 9'd9, "R4: flush_tag=2 keeps 250..255 + 0..2 (only 3..4 cleared)");
    chk(rob_tail_ext[7:0] === 8'd3, "R4: tail = flush_tag+1");

    // ---- R9. 派发期异常（非法指令/取指异常）：无任何写回也必须完成 -------
    //   I-15：fu=FU_NOP 的 uop 没有执行单元会产生完成项；ROB 必须在派发时直接
    //   置完成+异常，否则 head 永不完成 → ROB 填满、整核停摆。
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    begin : r9_disp_exc
      logic [7:0] h0;
      @(negedge clk);
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0,         39'hF000, 5'd0, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
      disp_entry[0].exc_cause = 5'(EXC_ILLEGAL);
      disp_entry[0].exc_tval  = 39'h0000_DEAD_BEEF;
      disp_entry[1] = mk(h0 + 8'd1,  39'hF004, 5'd3, 9'd120, 9'd9, 1'b0, 1'b0, 1'b0);
      disp_valid = 6'b000011;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(rob_count === 9'd2, "R9: two entries dispatched");
      chk(exc_commit === 1'b1 && (exc_lane === 3'd0),
          "R9: dispatch-time exception commits with no writeback at all");
      chk(exc_cause === EXC_ILLEGAL, "R9: illegal cause reaches retire");
      chk(exc_tval === 39'h0000_DEAD_BEEF, "R9: illegal tval reaches retire");
      chk(exc_pc === 39'hF000, "R9: illegal pc reaches retire");
      chk(ret_num === 3'd0, "R9: excepting instruction itself does not commit");
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10; flush_tag = h0;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      chk(rob_count === 9'd0, "R9: trap flush drains the ROB");
    end

    // ---- R10. 分支解析 flush 与本拍提交同拍：截断点之后的项不得提交 ------
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    begin : r10_flush_commit_same_cycle
      logic [7:0] h0;
      @(negedge clk);
      h0 = rob_tail_ext[7:0];
      for (int i = 0; i < 3; i++)
        disp_entry[i] = mk(h0 + 8'(i), 39'hF100 + 39'(i*4), 5'd4, 9'd130, 9'd20,
                           1'b0, 1'b0, 1'b0);
      disp_valid = 6'b000111;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(rob_count === 9'd3, "R10: three entries dispatched");
      // 三条先全部完成（下一拍起可见），再在"提交同拍"拉起 lane0 的分支解析 flush：
      // 不夹紧的话 commit_n 会是 3，把两个错路径项一起退休掉。
      @(negedge clk);
      wb_valid = 8'b00000111;
      for (int w = 0; w < 3; w++) wb_tag[w] = h0 + 8'(w);
      @(negedge clk);
      #0.1;
      flush_valid = 1'b1; flush_kind = 2'b01; flush_tag = h0; flush_br_valid = 1'b1;
      #0.1;
      chk(ret_num === 3'd1, "R10: commit clamped at the resolving branch (only lane0)");
      chk(ret_valid[0] === 1'b1 && ret_entry[0].rob_tag === h0, "R10: lane0 (the branch) commits");
      @(negedge clk);
      flush_valid = 1'b0; flush_br_valid = 1'b0; wb_valid = 8'h00;
      #0.1;
      chk(rob_count === 9'd0, "R10: younger entries dropped, ROB drained");
    end

    // =================================================================
    // Z) I-110：双目的条（`th.ldd`）的完成计数（wb_pend）
    //   判据：dispatch 时 `dst_arch[1]!=0 && dst_preg2!=0` ⇒ 该 ROB 项要等**两个**
    //   完成事件；首个完成只清欠账（不置 completed、不退休），第二个才完成。
    //   异常完成（任一笔 fault）立即完成（另一笔作废）。
    //   判别力：把 `wb_pend_q` 的置位去掉 ⇒ Z① 的首笔即退休（红）；
    //           把它常置 1 ⇒ Z③ 的单目项永不退休（红）。
    // =================================================================
    // ---- Z① 双目的：一笔完成不退休，两笔才退休 ----
    @(negedge clk);
    flush_valid = 1'b1; flush_kind = 2'b10;
    @(negedge clk);
    flush_valid = 1'b0;
    #0.1;
    begin : z1_pair_wb
      logic [7:0] h0;
      @(negedge clk);
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0, 39'hA000, 5'd5, 9'd100, 9'd5, 1'b0, 1'b0, 1'b0,
                         1'b1, 5'd6, 9'd101, 9'd6);
      disp_valid = 6'b000001;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(rob_count === 9'd1, "Z①: pair entry dispatched");
      // 第一笔（preg1）
      @(negedge clk);
      wb_valid = 8'b00000001; wb_tag[0] = h0;
      @(negedge clk);
      wb_valid = 8'b00000000;
      #0.1;
      chk(ret_num === 3'd0 && instret_en === 1'b0,
          "Z①: 首笔完成不得退休（还欠第二笔）");
      chk(rob_count === 9'd1, "Z①: entry still in ROB");
      // 第二笔（preg2）
      @(negedge clk);
      wb_valid = 8'b00000001; wb_tag[0] = h0;
      @(negedge clk);
      wb_valid = 8'b00000000;
      #0.1;
      chk(ret_num === 3'd1 && instret_en === 1'b1,
          "Z①: 第二笔完成后退休，instret 只算一条");
      chk(ret_free_en[0][0] === 1'b1 && ret_free_en[0][1] === 1'b1,
          "Z①: 退休释放两个旧 preg");
      // 第二目的的 am_rat 写口编号 = CORE_WIDTH（8 宽时是 8，6 宽时是 6）
      chk(am_int_en[0] === 1'b1 && am_int_en[CORE_WIDTH] === 1'b1,
          "Z①: am_rat 两个写口都放行（主目的 + 第二目的）");
      chk(am_int_arch[CORE_WIDTH] === 5'd6 && am_int_preg[CORE_WIDTH] === 9'd101,
          "Z①: 第二目的 am_rat 写 = (arch 6, preg 101)");
      @(negedge clk);
      chk(rob_count === 9'd0, "Z①: ROB drained");
    end

    // ---- Z② 双目的：首笔带异常 ⇒ 立即完成（另一笔作废）----
    @(negedge clk);
    begin : z2_pair_fault
      logic [7:0] h0;
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0, 39'hA100, 5'd5, 9'd110, 9'd5, 1'b0, 1'b0, 1'b0,
                         1'b1, 5'd6, 9'd111, 9'd6);
      disp_valid = 6'b000001;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(rob_count === 9'd1, "Z②: faulting pair dispatched");
      @(negedge clk);
      wb_valid = 8'b00000001; wb_tag[0] = h0;
      wb_exc_valid[0] = 1'b1; wb_exc_cause[0] = 5'd13; wb_exc_tval[0] = 39'h1111;
      @(negedge clk);
      wb_valid = 8'b00000000; wb_exc_valid = 8'b0;
      #0.1;
      chk(exc_commit === 1'b1 && exc_lane === 3'd0,
          "Z②: 首笔异常 ⇒ 该 tag 立即异常完成（另一笔作废）");
      chk(exc_cause === 5'd13 && exc_tval === 39'h1111, "Z②: 异常明细正确");
      chk(ret_num === 3'd0, "Z②: 异常条本身不提交");
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10; flush_tag = h0;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      chk(rob_count === 9'd0, "Z②: trap flush drains the ROB");
    end

    // ---- Z③ 单目的条：首笔即退休（反向量：不得被 wb_pend 卡住）----
    @(negedge clk);
    begin : z3_single_wb
      logic [7:0] h0;
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0, 39'hA200, 5'd7, 9'd120, 9'd7, 1'b0, 1'b0, 1'b0);
      disp_valid = 6'b000001;
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      @(negedge clk);
      wb_valid = 8'b00000001; wb_tag[0] = h0;
      @(negedge clk);
      wb_valid = 8'b00000000;
      #0.1;
      chk(ret_num === 3'd1, "Z③: 单目的条首笔即退休（不被 wb_pend 卡住）");
      chk(am_int_en[0] === 1'b1 && am_int_en[6] === 1'b0,
          "Z③: 无第二目的 ⇒ 写口 6 不放行");
      @(negedge clk);
      chk(rob_count === 9'd0, "Z③: ROB drained");
    end

    // ---- Z④ 退休组的"释放需求 ≤ 6"截断（freelist 只有 6 个释放口）----
    //   2 条双目的 + 4 条单目的 ⇒ 需求 2,4,5,6,(7 超) ⇒ 本组只提交 4 条。
    @(negedge clk);
    begin : z4_free_demand
      logic [7:0] h0;
      h0 = rob_tail_ext[7:0];
      disp_entry[0] = mk(h0,        39'hA300, 5'd5,  9'd130, 9'd5,  1'b0, 1'b0, 1'b0,
                         1'b1, 5'd6,  9'd131, 9'd6);
      disp_entry[1] = mk(h0 + 8'd1, 39'hA304, 5'd7,  9'd132, 9'd7,  1'b0, 1'b0, 1'b0,
                         1'b1, 5'd8,  9'd133, 9'd8);
      disp_entry[2] = mk(h0 + 8'd2, 39'hA308, 5'd9,  9'd134, 9'd9,  1'b0, 1'b0, 1'b0);
      disp_entry[3] = mk(h0 + 8'd3, 39'hA30C, 5'd10, 9'd135, 9'd10, 1'b0, 1'b0, 1'b0);
      disp_entry[4] = mk(h0 + 8'd4, 39'hA310, 5'd11, 9'd136, 9'd11, 1'b0, 1'b0, 1'b0);
      disp_entry[5] = mk(h0 + 8'd5, 39'hA314, 5'd12, 9'd137, 9'd12, 1'b0, 1'b0, 1'b0);
      disp_valid = 6'b111111;   // 只派发 6 条（本用例的释放需求按 6 条构造）
      @(negedge clk);
      disp_valid = '0;
      #0.1;
      chk(rob_count === 9'd6, "Z④: 6 entries queued");
      // 全部完成：双目的各两笔，单目的各一笔
      @(negedge clk);
      wb_valid = 8'b00111111;
      for (int w = 0; w < CORE_WIDTH; w++) wb_tag[w] = h0 + 8'(w);
      @(negedge clk);
      wb_tag[0] = h0; wb_tag[1] = h0 + 8'd1;   // 两条双目的的第二笔
      wb_valid  = 8'b00000011;
      @(negedge clk);
      wb_valid = 8'b00000000;
      #0.1;
      if (CORE_WIDTH == 6) begin
        // 释放需求 = 2+2+1+1+1+1 = 8 > FREE_PORTS(6) ⇒ 截断到 4 条
        chk(ret_num === 3'd4,
            $sformatf("Z④: 释放需求超 6 ⇒ 本组截断到 4 条 (ret_num=%0d)", ret_num));
        chk(ret_num == 3'd4 && ret_free_en[0][1] === 1'b1 && ret_free_en[1][1] === 1'b1,
            "Z④: 截断组内的两条双目的都释放两个 preg");
      end else begin
        // 8 宽：FREE_PORTS(8) = 需求 8 ⇒ 不截断，6 条全部提交
        chk(ret_num === NUM_W'(6),
            $sformatf("Z④: FREE_PORTS=CORE_WIDTH 已容纳 8 个释放 ⇒ 6 条全提交 (ret_num=%0d)", ret_num));
        chk(ret_free_en[0][1] === 1'b1 && ret_free_en[1][1] === 1'b1,
            "Z④: 两条双目的各释放两个 preg");
      end
      @(negedge clk);
      #0.1;
      if (CORE_WIDTH == 6)
        chk(rob_count === 9'd2, "Z④: 剩下 2 条留到下一组");
      else
        chk(rob_count === 9'd0, "Z④: 8 宽不截断 ⇒ ROB 已空");
      @(negedge clk);
      #0.1;
      chk(ret_num === 3'd2 || ret_num === 3'd0, "Z④: 剩余组继续提交/或本拍等待");
      @(negedge clk);
      #0.1;
      chk(rob_count === 9'd1 || rob_count === 9'd2 || rob_count === 9'd0,
          "Z④: 剩余组在后续拍提交完");
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      chk(rob_count === 9'd0, "Z④: flush drains the ROB");
    end

    // =================================================================
    // S. 顺序型串行指令提交拍的 arch next-PC（W1 flush 的重取 PC）
    //   实测形态（PMP_Sm_cfg_A_off_all-00）：`csrw pmpcfg0` @0x80002b7c 提交后，
    //   pcgen 的取指 PC 已到 0x80002bc0（下一个 64 B 取指块）；此时 ROB 若"提交后即空、
    //   本拍无 dispatch"，旧实现退 `empty_pc_i` ⇒ flush_ctrl 的重定向目标 = 0x80002bc0
    //   ⇒ 0x80002b80..0x80002bbc 共 11 条从未退休（签名错位一格）。
    //   正确值 = flush 那条指令自己的 pc+4。
    // =================================================================
    @(negedge clk);
    flush_valid = 1'b0;
    empty_pc    = 39'h2BC0;          // pcgen 当前取指 PC（已越过 flush 点）
    flush_pc    = 39'hDEAD;
    #0.1;

    // ---- S1. CSR 单独在 ROB：提交后 ROB 空、无 dispatch ----
    begin : s1_csr_only
      // 先退休一条普通指令 ⇒ 前端已 dispatch 过，redir 门控为 0（真实故障现场）
      step_one(39'h2B00);
      @(negedge clk); #0.1;
      chk(rob_count === 9'd0, "S1: 前置普通指令已排空");
      // csrw pmpcfg0, x5 @ 0x2B7C（32 bit）
      ser_step(39'h2B7C, 12'h3A0, 1'b1, 32'h3A02_9073);
      chk(ret_num === 3'd1 && ret_csr_req === 1'b1, "S1: CSR 单条提交");
      chk(ret_csr_addr === 12'h3A0, "S1: CSR 提交口选中 pmpcfg0");
      chk(9'(ret_num) === rob_count, "S1: 提交组吃满 ROB（提交后为空）");
      chk(disp_valid === '0, "S1: 本拍无 dispatch");
      chk(ret_next_pc === 39'h2B80,
          $sformatf("S1: 重取 PC = CSR 的 pc+4 (ret_next_pc=%h)", ret_next_pc));
      chk(ret_next_pc !== empty_pc, "S1: 不得退回 pcgen 取指 PC 0x2BC0");
      @(negedge clk); #0.1;
      chk(rob_count === 9'd0, "S1: ROB 保持空");
    end

    // ---- S2. 非串行项 drain：既有行为不变（仍退 empty_pc）----
    step_one(39'h2C00);
    chk(ret_num === 3'd1, "S2: 普通指令提交");
    chk(ret_next_pc === 39'h2C00 + 39'd4,
        $sformatf("S2: 普通指令 drain 取最后提交 pc+len (ret_next_pc=%h)", ret_next_pc));
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0, "S2: ROB 排空");

    // ---- S3. 背靠背两条 CSR：各自给出自己的 pc+4，flush 锁存不串味 ----
    begin : s3_back2back
      ser_step(39'h2B7C, 12'h3A0, 1'b1, 32'h3A02_9073);   // csrw pmpcfg0
      chk(ret_num === 3'd1 && ret_next_pc === 39'h2B80,
          $sformatf("S3: 第一条 CSR 重取 = 0x2B80 (ret_next_pc=%h)", ret_next_pc));
      // 下一拍 flush_ctrl 播出这条 W1 flush（kind=10，redirect = 0x2B80）
      @(negedge clk);
      flush_valid = 1'b1; flush_kind = 2'b10; flush_pc = 39'h2B80;
      flush_tag = rob_head_ext[7:0] - 8'd1;
      @(negedge clk);
      flush_valid = 1'b0;
      #0.1;
      chk(rob_count === 9'd0, "S3: flush 后 ROB 空");
      chk(ret_next_pc === 39'h2B80,
          $sformatf("S3: 无 dispatch 时 epc = 锁存的 redirect 目标 (ret_next_pc=%h)", ret_next_pc));
      // 第二条 CSR 紧接在 0x2B80：重取 PC 必须是它自己的 pc+4，不能沿用上一条的锁存
      ser_step(39'h2B80, 12'h300, 1'b1, 32'h3002_9073);   // csrw mstatus
      chk(ret_num === 3'd1 && ret_next_pc === 39'h2B84,
          $sformatf("S3: 第二条 CSR 重取 = 0x2B84 (ret_next_pc=%h)", ret_next_pc));
      @(negedge clk); #0.1;
      chk(rob_count === 9'd0, "S3: ROB 排空");
    end

    // ---- S4. flush 广播与 dispatch 同拍竞争 ----
    //   同拍 dispatch 项优先（第 2 档），且 flush 载荷仍被锁存、ROB 状态自洽。
    begin : s4_flush_disp
      logic [7:0] h0;
      @(negedge clk);
      chk(rob_count === 9'd0, "S4: 前置 ROB 空");
      h0 = rob_tail_ext[7:0];
      flush_valid = 1'b1; flush_kind = 2'b10; flush_pc = 39'h2C04;
      flush_tag = rob_head_ext[7:0] - 8'd1;
      disp_entry[0] = mk(h0, 39'h2B84, 5'd1, 9'd0, 9'd0, 1'b0, 1'b0, 1'b0);
      disp_valid = 6'b000001;
      #0.1;
      chk(ret_num === 3'd0, "S4: 同拍无提交");
      chk(ret_next_pc === 39'h2B84,
          $sformatf("S4: 同拍 dispatch 项优先于 flush 目标 (ret_next_pc=%h)", ret_next_pc));
      @(negedge clk);
      flush_valid = 1'b0; disp_valid = '0;
      #0.1;
      // flush 的 tail ← head（全截断到本拍提交数 0）⇒ 同拍 dispatch 项也被判死
      chk(rob_count === 9'd0, "S4: 全截断与 dispatch 同拍 ⇒ ROB 仍空");
      chk(ret_next_pc === 39'h2C04,
          $sformatf("S4: 无 dispatch 时退回锁存的 flush 目标 (ret_next_pc=%h)", ret_next_pc));
    end

    // ---- S5. 排除项：serializing 的 mret（架构下一条 PC 不是 pc+len）----
    ser_step(39'h2D00, 12'h000, 1'b0, 32'h3020_0073, 1'b1);   // mret
    chk(ret_num === 3'd1, "S5: mret 提交");
    chk(ret_next_pc === empty_pc,
        $sformatf("S5: mret 不套用顺序档（应由 xret 自己的 redirect 决定）(ret_next_pc=%h)",
                  ret_next_pc));
    @(negedge clk); #0.1;
    chk(rob_count === 9'd0, "S5: ROB 排空");

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors == 0) $display("RESULT: PASS"); else $display("RESULT: FAIL");
    $finish;
  end

  initial begin
    #400000;
    $display("TIMEOUT");
    $display("PASS %0d, FAIL %0d", checks, errors + 1);
    $finish;
  end

endmodule
