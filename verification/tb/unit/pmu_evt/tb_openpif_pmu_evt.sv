// tb_openpif_pmu_evt.sv — PMU 事件汇聚单元 TB
//
// 判据（每个事件都被"强制"触发一次并核对位索引）：
//   T1 复位后无事件；事件号 0 恒 0。
//   T2 BPU 抽头直通（0x06/0x07/0x08/0x09/0x1B/0x1C/0x26）。
//   T3 每个事件源单独驱动 → 只有对应位置位，其余位为 0。
//   T4 计数语义：电平类事件驱动 N 拍 → N 次；I-UTLB miss 是"每次 miss 一个
//      脉冲"（stall 码 3 保持 5 拍只算 1 次，退出再进再算 1 次）。
//   T5 全部事件同拍置位：互不抑制（每一位都还在）。
`timescale 1ns/1ps
module tb_openpif_pmu_evt;
  import openpif_pmu_evt_pkg::*;

  logic clk = 1'b0, rst_n = 1'b0;
  always #1 clk = ~clk;

  int checks = 0, errors = 0;
  task automatic chk(input bit cond, input string nm);
    checks++;
    if (!cond) begin errors++; $display("FAIL %s", nm); end
  endtask

  logic        l1i_miss, misaligned, lsu_ld_miss, lsu_st_miss, lsu_stall;
  logic        lsu_replay, iq_empty, iq_nogrant, lduse, redirect, misp_redirect;
  logic [3:0]  fe_stall;
  logic [63:0] bpu_evt, evt;

  openpif_pmu_evt dut (
      .clk_i (clk), .rst_n (rst_n),
      .l1i_miss_i (l1i_miss), .fe_stall_i (fe_stall), .misaligned_i (misaligned),
      .bpu_evt_i (bpu_evt),
      .lsu_ld_miss_i (lsu_ld_miss), .lsu_st_miss_i (lsu_st_miss),
      .lsu_stall_i (lsu_stall), .lsu_replay_i (lsu_replay),
      .iq_empty_i (iq_empty), .iq_nogrant_i (iq_nogrant),
      .lduse_i (lduse), .redirect_i (redirect), .misp_redirect_i (misp_redirect),
      .evt_o (evt)
  );

  task automatic clear_all();
    l1i_miss = 0; fe_stall = 0; misaligned = 0; bpu_evt = '0;
    lsu_ld_miss = 0; lsu_st_miss = 0; lsu_stall = 0; lsu_replay = 0;
    iq_empty = 0; iq_nogrant = 0; lduse = 0; redirect = 0; misp_redirect = 0;
    @(negedge clk);
  endtask

  // 只允许 bit 置位：mask 是"期望置位的位集合"
  function automatic bit only_bits(input logic [63:0] got, input logic [63:0] mask);
    return ((got & ~mask) == '0) && ((got & mask) == mask);
  endfunction

  task automatic step();
    @(posedge clk); #0.5;
  endtask

  initial begin
    clear_all();
    rst_n = 1'b1;
    repeat (2) @(negedge clk);

    // ---- T1 空输入 ------------------------------------------------------
    @(negedge clk); #0.5;
    chk(evt == '0, "T1 idle evt==0");
    chk(evt[0] == 1'b0, "T1 event 0 never driven");

    // ---- T2 BPU 直通 ----------------------------------------------------
    clear_all();
    bpu_evt = (64'd1 << 6) | (64'd1 << 7) | (64'd1 << 8) | (64'd1 << 9) |
              (64'd1 << 27) | (64'd1 << 28) | (64'd1 << 38);
    #0.5;
    chk(evt == bpu_evt, "T2 bpu evt passthrough");
    clear_all();

    // ---- T3 每个源单独驱动 ----------------------------------------------
    clear_all(); l1i_miss = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_L1I_MISS), "T3 l1i_miss -> 0x02");
    clear_all();

    clear_all(); lsu_ld_miss = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_L1D_LD_MISS), "T3 lsu_ld_miss -> 0x0D");
    clear_all();

    clear_all(); lsu_st_miss = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_L1D_ST_MISS), "T3 lsu_st_miss -> 0x0F");
    clear_all();

    clear_all(); lsu_stall = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_LSU_OTHER_STALL), "T3 lsu_stall -> 0x12");
    clear_all();

    clear_all(); lsu_replay = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_LSU_REPLAY), "T3 lsu_replay -> 0x34");
    clear_all();

    clear_all(); misaligned = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_MISALIGNED), "T3 misaligned -> 0x22");
    clear_all();

    clear_all(); iq_empty = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_IQ_EMPTY), "T3 iq_empty -> 0x33");
    clear_all();

    clear_all(); iq_nogrant = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_STALL_BE), "T3 iq_nogrant -> 0x28");
    clear_all();

    clear_all(); lduse = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_LOAD_USE), "T3 lduse -> 0x35");
    clear_all();

    clear_all(); redirect = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_REDIRECT), "T3 redirect -> 0x36");
    clear_all();

    clear_all(); misp_redirect = 1; #0.5;
    chk(only_bits(evt, 64'd1 << PE_MISP_REDIRECT), "T3 misp_redirect -> 0x37");
    chk((evt & (64'd1 << PE_REDIRECT)) == '0, "T3 misp-only does not assert 0x36");
    clear_all();

    clear_all(); redirect = 1; misp_redirect = 1; #0.5;
    chk(only_bits(evt, (64'd1 << PE_REDIRECT) | (64'd1 << PE_MISP_REDIRECT)),
        "T3 MISP event is a subset of redirect events");
    clear_all();

    // 每个 stall 码：总停顿位 0x27 + 分类位 0x2B+(c-1)
    for (int c = 1; c <= 8; c++) begin
      clear_all(); fe_stall = 4'(c); #0.5;
      // 进入码 3（ITLB miss）的那一拍同时有 0x03 的"miss 脉冲"（上升沿）
      chk(only_bits(evt, (64'd1 << PE_STALL_FE) |
                         (64'd1 << (PE_FE_STALL_CODE0 + (c - 1))) |
                         ((c == 3) ? (64'd1 << PE_ITLB_MISS) : 64'd0)),
          $sformatf("T3 fe_stall code %0d -> 0x27 + 0x%02x", c, PE_FE_STALL_CODE0 + c - 1));
      clear_all();
    end
    // 码 0 不停顿
    clear_all(); fe_stall = 4'd0; #0.5;
    chk(evt == '0, "T3 fe_stall code 0 -> no event");
    // 保留码 9..15 不停顿（不在分类表里，也不应出 0x27）
    for (int c = 9; c <= 15; c++) begin
      clear_all(); fe_stall = 4'(c); #0.5;
      chk(evt != '0 && evt[PE_STALL_FE], $sformatf("T3 fe_stall reserved %0d sets 0x27", c));
      clear_all();
    end

    // ---- T4 计数语义 ----------------------------------------------------
    // 电平类：lduse 连续 5 拍 → 5 次
    begin
      int n;
      n = 0;
      clear_all(); lduse = 1;
      for (int k = 0; k < 5; k++) begin
        #0.5; if (evt[PE_LOAD_USE]) n++;
        @(negedge clk);
      end
      chk(n == 5, "T4 lduse level counts 5 cycles");
      clear_all();
    end
    // I-UTLB miss：stall 码 3 保持 5 拍只出 1 个脉冲；退出后再次进入再出 1 个
    begin
      int n;
      n = 0;
      clear_all(); fe_stall = 4'd3;
      for (int k = 0; k < 5; k++) begin
        #0.5; if (evt[PE_ITLB_MISS]) n++;
        @(negedge clk);
      end
      chk(n == 1, "T4 itlb_miss one pulse per miss (held)");
      clear_all();            // 退出 stall 码 3
      clear_all(); fe_stall = 4'd3;
      #0.5;
      chk(evt[PE_ITLB_MISS], "T4 itlb_miss pulses again after re-entry");
      clear_all();
    end

    // ---- T5 全事件同拍 --------------------------------------------------
    clear_all();
    l1i_miss = 1; misaligned = 1; lsu_ld_miss = 1; lsu_st_miss = 1;
    lsu_stall = 1; lsu_replay = 1; iq_empty = 1; iq_nogrant = 1;
    lduse = 1; redirect = 1; misp_redirect = 1; fe_stall = 4'd2;
    bpu_evt = (64'd1 << 6) | (64'd1 << 38);
    #0.5;
    begin
      logic [63:0] want;
      want = '0;
      want[PE_L1I_MISS] = 1'b1; want[PE_MISALIGNED] = 1'b1;
      want[PE_L1D_LD_MISS] = 1'b1; want[PE_L1D_ST_MISS] = 1'b1;
      want[PE_LSU_OTHER_STALL] = 1'b1; want[PE_LSU_REPLAY] = 1'b1;
      want[PE_IQ_EMPTY] = 1'b1; want[PE_STALL_BE] = 1'b1;
      want[PE_LOAD_USE] = 1'b1; want[PE_REDIRECT] = 1'b1;
      want[PE_MISP_REDIRECT] = 1'b1;
      want[PE_STALL_FE] = 1'b1; want[PE_FE_STALL_CODE0 + 1] = 1'b1;
      want[6] = 1'b1; want[38] = 1'b1;
      chk(evt == want, "T5 all sources same cycle");
    end

    $display("PASS %0d, FAIL %0d", checks, errors);
    if (errors != 0) $fatal(1, "pmu_evt TB failed");
    $finish;
  end

endmodule
